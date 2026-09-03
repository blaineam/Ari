//
//  ClaudeCodeCLI.swift
//  Ari
//
//  Bridge to the user's own Claude Code CLI, so chat turns can be billed to an
//  existing Claude subscription instead of a metered Anthropic API key.
//
//  WHY A HELPER SCRIPT INSTEAD OF `Process`:
//  Ari ships with ENABLE_APP_SANDBOX. A sandboxed process cannot exec a binary
//  outside its container, and — just as important — cannot even *see* one:
//  `FileManager.fileExists` on ~/.local/bin/claude returns false under the
//  sandbox whether or not the CLI is installed. So both the resolution and the
//  execution have to happen on the far side of the sandbox boundary, in a
//  script the user has explicitly installed into their Application Scripts
//  folder. That is the same NSUserUnixTask mechanism CodeSession/ShellExecutor
//  already uses, and it is Apple's sanctioned route rather than a bypass: the
//  user hands over the directory with an open panel.
//
//  WHY THE PROMPT NEVER BECOMES AN ARGUMENT:
//  `exec.sh` (the CodeSession helper) ends in `zsh -c "$CMD"`, which is correct
//  for agent shell commands but catastrophic for chat text — a message
//  containing backticks or $(...) would execute in the user's shell. This
//  helper takes a real argv from NSUserUnixTask and never builds a command
//  string, and the prompt itself travels over stdin as stream-json. There is
//  no shell parsing anywhere in the path.
//

import Foundation
#if os(macOS)
import AppKit
#endif

// MARK: - Errors

enum ClaudeAgentError: LocalizedError {
    case unsupportedPlatform
    case helperNotInstalled
    case cliNotFound
    case notSignedIn
    case launchFailed(String)
    case agentError(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            return "The Claude Agent provider is available on Mac only."
        case .helperNotInstalled:
            return "Claude Agent helper isn't installed yet. Open Settings → Cloud Providers → Claude Agent to set it up."
        case .cliNotFound:
            return "Claude Code isn't installed on this Mac. Install it, then try again."
        case .notSignedIn:
            return "Claude Code isn't signed in. Run `claude auth login` in Terminal, then try again."
        case .launchFailed(let detail):
            return "Couldn't start Claude Code: \(detail)"
        case .agentError(let detail):
            return detail
        }
    }
}

// MARK: - Probe result

/// What a `probe` run of the helper reports back about the user's install.
struct ClaudeCLIProbe: Equatable, Sendable {
    var binaryPath: String
    var version: String
    var loggedIn: Bool
    /// e.g. "claudeai" (subscription) or "apiKey" (metered).
    var authMethod: String

    /// True when turns will be billed to a Claude subscription rather than to
    /// API credits. `authMethod` is the CLI's own word for it; anything that
    /// isn't an API key means OAuth, which is what a subscription login uses.
    var usesSubscription: Bool {
        loggedIn && authMethod.lowercased() != "apikey"
    }

    var shortVersion: String {
        version.split(separator: " ").first.map(String.init) ?? version
    }
}

// MARK: - CLI bridge

@MainActor
final class ClaudeCodeCLI: ObservableObject {
    static let shared = ClaudeCodeCLI()

    /// Nil until a probe has run; non-nil means the CLI was found and answered.
    @Published private(set) var probe: ClaudeCLIProbe?
    @Published private(set) var isProbing = false
    /// Last probe failure, for the settings UI to explain what to fix.
    @Published private(set) var probeError: String?

    private init() {}

    // MARK: Helper script

    /// Bump when the script body changes so existing installs get rewritten.
    nonisolated static let helperVersionMarker = "Ari Claude Agent Helper v1"

    nonisolated static let helperScriptName = "claude-agent.sh"

    /// Runs outside the App Sandbox. Resolution happens here because this is
    /// the only side of the boundary where PATH and $HOME are real.
    nonisolated private static let helperScriptContent = """
    #!/bin/zsh -l
    # \(helperVersionMarker)
    # Installed by Ari. Runs the user's own Claude Code CLI outside the App Sandbox.
    #
    # Arguments: <mode> [args...]
    #   probe        — report binary path, version and auth status as JSON
    #   run [args…]  — exec the CLI, passing arguments through verbatim
    #
    # The chat prompt is NEVER an argument — it arrives on stdin as stream-json.
    # Nothing here goes through `zsh -c`, so message text cannot become shell code.

    # A Claude subscription only pays for the turn when no API key is visible to
    # the CLI. If any of these leak in from the parent environment, Claude Code
    # silently bills the metered API instead — which is the exact thing this
    # provider exists to avoid. Unset them before resolving anything.
    unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL 2>/dev/null

    resolve_claude() {
      local c
      if [[ -n "$ARI_CLAUDE_BIN" && -x "$ARI_CLAUDE_BIN" ]]; then
        print -r -- "$ARI_CLAUDE_BIN"; return 0
      fi
      c=$(command -v claude 2>/dev/null)
      if [[ -n "$c" && -x "$c" ]]; then print -r -- "$c"; return 0; fi
      for c in "$HOME/.local/bin/claude" /opt/homebrew/bin/claude /usr/local/bin/claude; do
        [[ -x "$c" ]] && { print -r -- "$c"; return 0; }
      done
      # The Claude desktop app bundles its own copy and never puts it on PATH,
      # which is the common case on a Mac that has not run the CLI installer.
      local -a bundled
      bundled=( "$HOME/Library/Application Support/Claude/claude-code"/*/claude.app/Contents/MacOS/claude(NOm) )
      if [[ -n "${bundled[1]}" && -x "${bundled[1]}" ]]; then
        print -r -- "${bundled[1]}"; return 0
      fi
      return 1
    }

    BIN=$(resolve_claude) || {
      print -r -- 'ari-helper: claude-code-not-found' >&2
      exit 127
    }

    MODE="$1"
    shift

    case "$MODE" in
      probe)
        VER=$("$BIN" --version 2>/dev/null | head -1)
        AUTH=$("$BIN" auth status --json 2>/dev/null)
        [[ -z "$AUTH" ]] && AUTH='null'
        print -r -- "{\\"binary\\":\\"$BIN\\",\\"version\\":\\"$VER\\",\\"auth\\":$AUTH}"
        exit 0
        ;;
      run)
        # A stable, boring working directory. With --tools "" there is nothing
        # for the CLI to read here; it only wants somewhere to anchor a session.
        WORKDIR="$HOME/Library/Application Support/Ari/ClaudeAgent"
        mkdir -p "$WORKDIR" 2>/dev/null
        cd "$WORKDIR" 2>/dev/null || cd "$HOME" || exit 1
        exec "$BIN" "$@"
        ;;
      *)
        print -r -- "ari-helper: unknown mode: $MODE" >&2
        exit 2
        ;;
    esac
    """

    #if os(macOS)

    nonisolated static var applicationScriptsDirectory: URL? {
        try? FileManager.default.url(
            for: .applicationScriptsDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )
    }

    nonisolated static var helperScriptURL: URL? {
        applicationScriptsDirectory?.appendingPathComponent(helperScriptName)
    }

    /// Installed **and** current. A stale script is treated as absent so the
    /// upgrade path runs instead of executing an old contract.
    nonisolated static var isHelperInstalled: Bool {
        guard let url = helperScriptURL,
              FileManager.default.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }
        return content.contains(helperVersionMarker)
    }

    /// Install (or refresh) the helper script.
    ///
    /// Tries a direct write first: if the user already granted the Application
    /// Scripts folder for the CodeSession shell helper, this succeeds silently
    /// and they never see a second dialog. Only when that fails do we ask.
    @MainActor
    static func installHelper() async throws {
        if let url = helperScriptURL, writeScript(to: url) {
            print("✅ [ClaudeCodeCLI] Helper installed at \(url.path) (\(helperVersionMarker))")
            return
        }

        let scriptsDir: URL
        do {
            scriptsDir = try FileManager.default.url(
                for: .applicationScriptsDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
        } catch {
            let bundleId = Bundle.main.bundleIdentifier ?? "com.blaineam.Ari"
            scriptsDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Scripts")
                .appendingPathComponent(bundleId)
        }

        let panel = NSOpenPanel()
        panel.title = "Set Up Claude Agent"
        panel.message = """
        Ari needs one-time permission to install a small helper script, so it can run your own Claude Code CLI outside the App Sandbox.

        Steps:
        1. Leave this folder selected (Application Scripts → this app). Do not pick Documents or Desktop.
        2. Click “Open” / Grant Access.
        3. Ari installs \(helperScriptName) here. You only do this once.

        Folder:
        \(scriptsDir.path)
        """
        panel.prompt = "Open"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = scriptsDir
        panel.canCreateDirectories = true

        let response = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
        }

        guard response == .OK, let selectedURL = panel.url else {
            throw CancellationError()
        }

        // The user may have selected the parent rather than the app's own folder.
        let bundleId = Bundle.main.bundleIdentifier ?? "com.blaineam.Ari"
        let targetDir: URL
        if selectedURL.lastPathComponent == "Application Scripts" {
            targetDir = selectedURL.appendingPathComponent(bundleId, isDirectory: true)
            try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        } else {
            targetDir = selectedURL
        }

        let scriptURL = targetDir.appendingPathComponent(helperScriptName)
        guard writeScript(to: scriptURL) else {
            throw ClaudeAgentError.launchFailed("Couldn't write \(helperScriptName) to \(targetDir.path)")
        }
        print("✅ [ClaudeCodeCLI] Helper installed at \(scriptURL.path) (\(helperVersionMarker))")
    }

    /// Write + chmod, reporting success rather than throwing: callers use the
    /// false return to decide whether the open panel is actually needed.
    @discardableResult
    nonisolated private static func writeScript(to url: URL) -> Bool {
        do {
            try helperScriptContent.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    #else

    // iOS/watchOS have no Application Scripts directory and no way to run a
    // local process; the provider is inert rather than conditionally compiled
    // out, so persisted selections still decode.
    nonisolated static var applicationScriptsDirectory: URL? { nil }
    nonisolated static var helperScriptURL: URL? { nil }
    nonisolated static var isHelperInstalled: Bool { false }

    @MainActor
    static func installHelper() async throws {
        throw ClaudeAgentError.unsupportedPlatform
    }

    #endif

    // MARK: Probe

    /// Ask the helper what's installed and how it's authenticated.
    ///
    /// Note this reads the login keychain on the far side, so the first call
    /// after install can raise a keychain prompt — which is why it runs on an
    /// explicit user action (opening settings / picking the provider) rather
    /// than at launch.
    func refreshProbe() async {
        #if os(macOS)
        guard !isProbing else { return }
        isProbing = true
        probeError = nil
        defer { isProbing = false }

        guard Self.isHelperInstalled else {
            probe = nil
            probeError = ClaudeAgentError.helperNotInstalled.errorDescription
            return
        }

        do {
            // The reader callback fires off the calling task, so the lines have
            // to land somewhere Sendable rather than in a captured local.
            let sink = LineSink()
            let exit = try await ClaudeAgentProcess.run(arguments: ["probe"]) { line in
                sink.append(line)
            }
            let output = sink.joined
            guard exit == 0 else {
                probe = nil
                probeError = exit == 127
                    ? ClaudeAgentError.cliNotFound.errorDescription
                    : "Claude Code probe exited with status \(exit)."
                return
            }
            guard let data = output.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let binary = json["binary"] as? String, !binary.isEmpty else {
                probe = nil
                probeError = "Couldn't read the Claude Code probe output."
                return
            }
            let auth = json["auth"] as? [String: Any]
            probe = ClaudeCLIProbe(
                binaryPath: binary,
                version: (json["version"] as? String) ?? "",
                loggedIn: (auth?["loggedIn"] as? Bool) ?? false,
                authMethod: (auth?["authMethod"] as? String) ?? "none"
            )
        } catch {
            probe = nil
            probeError = error.localizedDescription
        }
        #else
        probeError = ClaudeAgentError.unsupportedPlatform.errorDescription
        #endif
    }

    /// Cheap synchronous gate for the model picker: the provider only appears
    /// when there is a real chance it will work.
    nonisolated static var isAvailable: Bool {
        #if os(macOS)
        return isHelperInstalled
        #else
        return false
        #endif
    }
}

/// Thread-safe collector for lines arriving on a reader callback.
final class LineSink: @unchecked Sendable {
    private var lines: [String] = []
    private let lock = NSLock()

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
    }

    var joined: String {
        lock.lock()
        defer { lock.unlock() }
        return lines.joined()
    }
}

// MARK: - Session mapping

/// Maps an Ari conversation to a Claude Code session id, so follow-up turns
/// resume server-side context instead of re-uploading the transcript.
///
/// Kept in UserDefaults rather than on `Conversation` deliberately: the ids are
/// machine-local (they name sessions in *this* Mac's ~/.claude store), so they
/// must not ride along with a conversation that syncs to iPhone or another Mac.
enum ClaudeAgentSessionStore {
    private static let key = "ClaudeAgent_SessionIDs"

    static func sessionID(for conversationID: UUID) -> String? {
        let map = UserDefaults.standard.dictionary(forKey: key) as? [String: String]
        return map?[conversationID.uuidString]
    }

    static func setSessionID(_ sessionID: String, for conversationID: UUID) {
        var map = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
        map[conversationID.uuidString] = sessionID
        UserDefaults.standard.set(map, forKey: key)
    }

    static func clear(for conversationID: UUID) {
        var map = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
        map.removeValue(forKey: conversationID.uuidString)
        UserDefaults.standard.set(map, forKey: key)
    }

    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

// MARK: - Process wrapper

#if os(macOS)

/// One run of the helper script.
///
/// Wraps NSUserUnixTask with a writable stdin and line-framed stdout, which is
/// what makes cancellation possible: NSUserUnixTask cannot be signalled or
/// killed (see ShellExecutor.cancelCurrentCommand), so the only way to stop a
/// turn in flight is to ask the CLI to stop over its own input stream.
final class ClaudeAgentProcess: @unchecked Sendable {

    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    private var stdinClosed = false

    /// Run to completion, invoking `onLine` for each complete stdout line.
    /// Convenience for one-shot modes like `probe`.
    static func run(
        arguments: [String],
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> Int32 {
        let proc = ClaudeAgentProcess()
        return try await proc.execute(arguments: arguments, onLine: onLine, onStart: nil)
    }

    /// Execute the helper. `onStart` receives `self` once stdin is live, so the
    /// caller can write the prompt and, later, an interrupt.
    func execute(
        arguments: [String],
        onLine: @escaping @Sendable (String) -> Void,
        onStart: (@Sendable (ClaudeAgentProcess) -> Void)?
    ) async throws -> Int32 {
        guard let scriptURL = ClaudeCodeCLI.helperScriptURL,
              FileManager.default.fileExists(atPath: scriptURL.path) else {
            throw ClaudeAgentError.helperNotInstalled
        }

        let task: NSUserUnixTask
        do {
            task = try NSUserUnixTask(url: scriptURL)
        } catch {
            throw ClaudeAgentError.launchFailed(error.localizedDescription)
        }

        task.standardInput = stdinPipe.fileHandleForReading
        task.standardOutput = stdoutPipe.fileHandleForWriting
        task.standardError = stderrPipe.fileHandleForWriting

        // Line framing. The CLI emits newline-delimited JSON, but a read can
        // land mid-line or mid-UTF-8-sequence, so buffer bytes and only hand
        // over complete lines.
        let buffer = ByteBuffer()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            for line in buffer.appendAndDrainLines(chunk) {
                onLine(line)
            }
        }

        let stderrBuffer = ByteBuffer()
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            _ = stderrBuffer.appendAndDrainLines(chunk)
        }

        // Hand the caller the live stdin OFF this thread. A turn carrying
        // images is far larger than a pipe buffer, so a synchronous write here
        // would block before the child exists to drain it — deadlocking the
        // turn instead of sending it. Writing concurrently lets the child start
        // and consume as we go.
        if let onStart {
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                onStart(self)
            }
        }

        let exitCode: Int32 = try await withCheckedThrowingContinuation { continuation in
            task.execute(withArguments: arguments) { error in
                // Close the write ends so the readers see EOF, then drain.
                self.stdoutPipe.fileHandleForWriting.closeFile()
                self.stderrPipe.fileHandleForWriting.closeFile()
                self.stdoutPipe.fileHandleForReading.readabilityHandler = nil
                self.stderrPipe.fileHandleForReading.readabilityHandler = nil

                if let tail = try? self.stdoutPipe.fileHandleForReading.readToEnd(), !tail.isEmpty {
                    for line in buffer.appendAndDrainLines(tail, flush: true) {
                        onLine(line)
                    }
                } else {
                    for line in buffer.flushRemainder() { onLine(line) }
                }
                _ = try? self.stderrPipe.fileHandleForReading.readToEnd()

                self.closeInput()

                var status: Int32 = 0
                if let nsError = error as NSError? {
                    if nsError.domain == NSPOSIXErrorDomain {
                        status = Int32(nsError.code)
                    } else {
                        continuation.resume(throwing: ClaudeAgentError.launchFailed(nsError.localizedDescription))
                        return
                    }
                }
                continuation.resume(returning: status)
            }
        }

        if exitCode == 127 {
            throw ClaudeAgentError.cliNotFound
        }
        return exitCode
    }

    /// Write one NDJSON object to the CLI's stdin.
    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return }
        var line = data
        line.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        guard !stdinClosed else { return }
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: line)
        } catch {
            // Broken pipe means the CLI already exited; the result event (or
            // exit status) is the authority on what happened, not this write.
        }
    }

    /// Ask the CLI to abandon the turn in flight.
    ///
    /// The init event advertises `interrupt_receipt_v1`, i.e. the running
    /// session accepts a control request on stdin. This is the only cancel
    /// available to us — NSUserUnixTask children cannot be signalled.
    func interrupt() {
        send([
            "type": "control_request",
            "request_id": UUID().uuidString,
            "request": ["subtype": "interrupt"]
        ])
    }

    func closeInput() {
        lock.lock()
        defer { lock.unlock() }
        guard !stdinClosed else { return }
        stdinClosed = true
        try? stdinPipe.fileHandleForWriting.close()
    }
}

/// Accumulates bytes and hands back whole lines, tolerating chunk boundaries
/// that fall inside a multi-byte character.
private final class ByteBuffer: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()

    func appendAndDrainLines(_ chunk: Data, flush: Bool = false) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)

        var lines: [String] = []
        while let newlineIndex = data.firstIndex(of: 0x0A) {
            let lineData = data[data.startIndex..<newlineIndex]
            data = data[data.index(after: newlineIndex)...]
            if let line = String(data: lineData, encoding: .utf8),
               !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append(line)
            }
        }
        if flush, !data.isEmpty, let line = String(data: data, encoding: .utf8) {
            data = Data()
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { lines.append(line) }
        }
        return lines
    }

    /// Final unterminated line, if the CLI exited without a trailing newline.
    func flushRemainder() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else { return [] }
        data = Data()
        return line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [line]
    }
}

#endif
