//
//  InteractiveShellSession.swift
//  Ari
//
//  Persistent multi-command shell over pipes (not a full PTY).
//  Keeps one zsh process alive so `cd`, exports, and shell state persist
//  across user Terminal sidebar commands — much closer to a real shell
//  than one-shot `zsh -c` each line.
//
//  Protocol: each command is written to stdin; the wrapper prints
//  ___ARI_DONE_<exitcode>___ when finished so we know when to re-enable input.
//

import Foundation
#if os(macOS)
import AppKit

@MainActor
final class InteractiveShellSession: ObservableObject {
    static let shared = InteractiveShellSession()

    @Published private(set) var isAlive = false
    @Published private(set) var isBusy = false
    @Published private(set) var lastExitCode: Int32 = 0
    @Published private(set) var cwdDisplay: String = ""
    /// Optional dedicated console for multi-session terminals; defaults to shared.
    weak var boundConsole: TerminalConsole?

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var workspaceRoot: URL?
    private let doneMarkerPrefix = "___ARI_DONE_"
    private var lineBuffer = Data()
    private var continuation: CheckedContinuation<Int32, Never>?

    init() {}

    private var console: TerminalConsole { boundConsole ?? .shared }

    /// Start a long-lived shell in the workspace.
    /// Never nests `sandbox-exec` under App Sandbox (that breaks `echo hello`).
    /// Prefer one-shot Shell Helper for real CLIs; this session is for cd/env state.
    func start(workspace: URL, useSeatbelt: Bool = false) throws {
        stop()
        workspaceRoot = workspace
        cwdDisplay = workspace.path
        _ = workspace.startAccessingSecurityScopedResource()

        let process = Process()
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()

        // Wrapper keeps zsh state; marks completion so UI can accept next command.
        // set +e so failed commands don't kill the session.
        // Use printf carefully — Swift interpolates the marker once.
        let wrapper = """
        set +e
        builtin cd \(shellQuote(workspace.path)) || exit 1
        export ARI_WORKSPACE=\(shellQuote(workspace.path))
        export ARI_INTERACTIVE_SHELL=1
        unset ANTHROPIC_API_KEY OPENAI_API_KEY GROK_API_KEY GOOGLE_API_KEY GEMINI_API_KEY
        while IFS= read -r __ari_cmd; do
          if [ -z "$__ari_cmd" ]; then
            printf '\\n\(doneMarkerPrefix)0___\\n'
            continue
          fi
          eval "$__ari_cmd"
          __ec=$?
          printf '\\n___ARI_CWD_%s___\\n' "$(builtin pwd)"
          printf '\(doneMarkerPrefix)%d___\\n' "$__ec"
        done
        """

        // Plain zsh only — no nested seatbelt (App Sandbox already applies).
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", wrapper]
        process.currentDirectoryURL = workspace
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        var env = ProcessInfo.processInfo.environment
        for key in env.keys where ["API_KEY", "SECRET", "TOKEN", "PASSWORD"].contains(where: { key.uppercased().contains($0) }) {
            env.removeValue(forKey: key)
        }
        env["ARI_WORKSPACE"] = workspace.path
        process.environment = env

        try process.run()
        self.process = process
        self.stdinHandle = inPipe.fileHandleForWriting
        self.stdoutHandle = outPipe.fileHandleForReading
        self.stderrHandle = errPipe.fileHandleForReading
        self.isAlive = true

        attachReaders()
        console.appendSystem(
            "[live shell started — state persists (cd/exports). For host CLIs install/update Shell Helper in Code Session settings.]"
        )
        console.workingDirectoryDisplay = workspace.path
    }

    func stop() {
        if let cont = continuation {
            continuation = nil
            cont.resume(returning: -1)
        }
        process?.terminate()
        process = nil
        try? stdinHandle?.close()
        try? stdoutHandle?.close()
        try? stderrHandle?.close()
        stdinHandle = nil
        stdoutHandle = nil
        stderrHandle = nil
        isAlive = false
        isBusy = false
        lineBuffer = Data()
    }

    /// Send one command line into the living shell. Streams output until done marker.
    @discardableResult
    func run(_ command: String) async -> Int32 {
        guard isAlive, let stdin = stdinHandle, process?.isRunning == true else {
            console.appendSystem("Interactive shell is not running — start it first.")
            return -1
        }
        if isBusy {
            console.appendSystem("Shell is busy — wait for the current command.")
            return -1
        }
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        // Prevent nested marker smuggling
        guard !line.contains(doneMarkerPrefix) else {
            console.appendSystem("[blocked] invalid command content")
            return -1
        }
        if let reason = ShellExecutor.isHardBlocked(line) {
            console.appendSystem("[BLOCKED] \(reason)")
            return -1
        }

        isBusy = true
        console.beginCommand(line, cwd: cwdDisplay, executor: nil)
        // Write command + newline
        if let data = (line + "\n").data(using: .utf8) {
            try? stdin.write(contentsOf: data)
        }

        let code: Int32 = await withCheckedContinuation { cont in
            self.continuation = cont
        }
        lastExitCode = code
        isBusy = false
        console.finishCommand(exitCode: code, duration: 0)
        return code
    }

    private func attachReaders() {
        stdoutHandle?.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { @MainActor in
                self?.ingest(data, isStderr: false)
            }
        }
        stderrHandle?.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { @MainActor in
                self?.ingest(data, isStderr: true)
            }
        }
        process?.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isAlive {
                    self.console.appendSystem("[interactive shell exited]")
                }
                self.isAlive = false
                self.isBusy = false
                if let cont = self.continuation {
                    self.continuation = nil
                    cont.resume(returning: -1)
                }
            }
        }
    }

    private func ingest(_ data: Data, isStderr: Bool) {
        lineBuffer.append(data)
        while let range = lineBuffer.range(of: Data([0x0A])) { // \n
            let lineData = lineBuffer.subdata(in: lineBuffer.startIndex..<range.lowerBound)
            lineBuffer.removeSubrange(lineBuffer.startIndex...range.lowerBound)
            let line = String(data: lineData, encoding: .utf8) ?? ""
            handleLine(line, isStderr: isStderr)
        }
    }

    private func handleLine(_ line: String, isStderr: Bool) {
        if line.hasPrefix("___ARI_CWD_"), line.hasSuffix("___") {
            let cwd = String(line.dropFirst("___ARI_CWD_".count).dropLast(3))
            if !cwd.isEmpty {
                cwdDisplay = cwd
                console.workingDirectoryDisplay = cwd
            }
            return
        }
        if line.hasPrefix(doneMarkerPrefix), line.hasSuffix("___") {
            let codeStr = String(line.dropFirst(doneMarkerPrefix.count).dropLast(3))
            let code = Int32(codeStr) ?? 0
            if let cont = continuation {
                continuation = nil
                cont.resume(returning: code)
            }
            return
        }
        if !line.isEmpty || isBusy {
            console.appendStream(line + "\n", isStderr: isStderr)
        }
    }

    private func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

#else

// iOS: no process spawning. Surface matches macOS so multi-session sidebar models compile.
@MainActor
final class InteractiveShellSession: ObservableObject {
    static let shared = InteractiveShellSession()
    @Published private(set) var isAlive = false
    @Published private(set) var isBusy = false
    @Published private(set) var lastExitCode: Int32 = 0
    @Published private(set) var cwdDisplay: String = ""
    /// Present for API parity with macOS multi-session terminals (unused on iOS).
    weak var boundConsole: TerminalConsole?
    func start(workspace: URL, useSeatbelt: Bool = false) throws {}
    func stop() {}
    @discardableResult func run(_ command: String) async -> Int32 { -1 }
}

#endif
