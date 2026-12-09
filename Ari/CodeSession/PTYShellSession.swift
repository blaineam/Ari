//
//  PTYShellSession.swift
//  Ari
//
//  A real interactive terminal session: the user's login shell running inside
//  a pseudo-terminal, exactly as Terminal.app launches it (prompt, colors, job
//  control, full-screen apps like vim/htop/claude), with raw VT bytes streamed
//  to a terminal emulator view.
//
//  TRANSPORT
//  The App Sandbox cannot `forkpty` a shell that sees the user's real
//  environment, so the PTY lives in the Shell Helper (`term.sh`, see
//  `ShellExecutor.terminalHelperScriptContent`) which NSUserUnixTask runs
//  outside the sandbox. We talk to it over plain pipes: stdin carries
//  keystrokes, stdout carries terminal output. Window size changes go over a
//  named pipe (`COLS ROWS\n`) that the helper turns into `stty` on the slave
//  tty, which raises SIGWINCH in the shell like any real terminal resize.
//
//  When the helper is not installed we fall back to running the very same
//  script body as an in-sandbox Process. That still gives a PTY, but every
//  child inherits the App Sandbox, so Homebrew tools that write outside the
//  container will fail — the UI says so.
//
//  MIRROR
//  Every byte is also parsed by a headless SwiftTerm `Terminal`, so the
//  session can hand out a plain-text snapshot of the screen (`screenText`)
//  to the agent's `terminal_read` tool and, later, to a remote device, with
//  no dependency on a view being on screen. `replayBuffer` keeps the last
//  512KB of raw output so a view attached late (or a remote mirror) can catch
//  up and render the same screen.
//

import Foundation
import SwiftTerm

/// Anything a terminal emulator view can attach to: raw bytes out, keystrokes
/// in, window size. `PTYShellSession` on macOS; a remote mirror on iOS later.
@MainActor
protocol TerminalByteStream: AnyObject {
    /// Raw output bytes for the attached view. Set by the view; one view at a time.
    var onOutput: ((Data) -> Void)? { get set }
    /// Recent raw output so a late-attached view can rebuild the screen.
    var replayBuffer: Data { get }
    func write(_ data: Data)
    func resize(cols: Int, rows: Int)
}

#if os(macOS)
import AppKit

@MainActor
final class PTYShellSession: ObservableObject, Identifiable, TerminalByteStream {
    enum Backend: String {
        case helper = "Shell Helper (host shell, outside App Sandbox)"
        case sandboxedProcess = "App Sandbox process (install Shell Helper for host tools)"
    }

    struct StartError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    let id: UUID
    @Published private(set) var isAlive = false
    @Published private(set) var isStarting = false
    @Published private(set) var backend: Backend?
    /// Title reported by the shell via OSC 0/2 (e.g. "vim main.swift"), or empty.
    @Published private(set) var title: String = ""
    /// Working directory reported via OSC 7 when the shell emits it; else the launch dir.
    @Published private(set) var cwdDisplay: String = ""
    @Published private(set) var exitStatus: Int32?
    @Published private(set) var cols: Int = 80
    @Published private(set) var rows: Int = 24
    /// Monotonic count of output chunks — lets a remote mirror detect gaps.
    @Published private(set) var outputSequence: UInt64 = 0
    @Published private(set) var lastError: String?

    var onOutput: ((Data) -> Void)?
    /// Second tap on the output stream for the remote mirror
    /// (`TerminalMirrorPublisher`), with the chunk's sequence number. Separate
    /// from `onOutput`, which the on-screen view owns.
    var onMirrorOutput: ((Data, UInt64) -> Void)?
    private(set) var replayBuffer = Data()
    private let replayLimit = 512 * 1024

    /// Sizes reported by the local view and, when mirroring, a remote viewer.
    /// The PTY takes the local size unless the user opted into
    /// `TerminalMirrorSettings.remoteResizeEnabled`, in which case it grows to
    /// the larger of the two so neither viewer sees wrapped lines.
    private var localViewerSize: (cols: Int, rows: Int)?
    private var remoteViewerSize: (cols: Int, rows: Int)?

    /// Headless screen model for text snapshots (`screenText`).
    private let mirror: Terminal
    private let mirrorDelegate: MirrorDelegate

    private var stdinWriter: FileHandle?
    private var stdoutReader: FileHandle?
    private var process: Process?
    private var unixTask: NSUserUnixTask?
    private var controlFIFOPath: String?
    private var workspaceURL: URL?
    private var holdsSecurityScope = false
    private var generation = 0

    init(id: UUID = UUID()) {
        self.id = id
        let delegate = MirrorDelegate()
        var options = TerminalOptions.default
        options.cols = 80
        options.rows = 24
        options.scrollback = 5_000
        self.mirrorDelegate = delegate
        self.mirror = Terminal(delegate: delegate, options: options)
        delegate.owner = self
    }

    // MARK: - Lifecycle

    /// Launch the shell. Prefers the Shell Helper; falls back to an in-sandbox
    /// Process when the helper is missing (PTY still works, host PATH may not).
    func start(workspace: URL, cols: Int? = nil, rows: Int? = nil) throws {
        stop()
        generation += 1
        let gen = generation
        if let cols { self.cols = max(2, cols) }
        if let rows { self.rows = max(2, rows) }
        workspaceURL = workspace
        cwdDisplay = workspace.path
        title = ""
        exitStatus = nil
        lastError = nil
        replayBuffer.removeAll(keepingCapacity: true)
        mirror.resize(cols: self.cols, rows: self.rows)
        mirror.resetToInitialState()

        holdsSecurityScope = workspace.startAccessingSecurityScopedResource()

        let fifo = Self.makeControlFIFO(for: id)
        controlFIFOPath = fifo

        let inPipe = Pipe()
        let outPipe = Pipe()
        stdinWriter = inPipe.fileHandleForWriting
        stdoutReader = outPipe.fileHandleForReading
        attachReader(outPipe.fileHandleForReading, generation: gen)

        let args = [workspace.path, fifo ?? "", String(self.cols), String(self.rows)]

        if ShellExecutor.isTerminalHelperInstalled, let scriptURL = ShellExecutor.terminalHelperScriptURL {
            do {
                let task = try NSUserUnixTask(url: scriptURL)
                task.standardInput = inPipe.fileHandleForReading
                task.standardOutput = outPipe.fileHandleForWriting
                task.standardError = outPipe.fileHandleForWriting
                unixTask = task
                backend = .helper
                isStarting = true
                isAlive = true
                task.execute(withArguments: args) { [weak self] error in
                    // Parent closes its copies so the reader sees EOF once the helper is gone.
                    try? outPipe.fileHandleForWriting.close()
                    try? inPipe.fileHandleForReading.close()
                    Task { @MainActor in
                        guard let self, self.generation == gen else { return }
                        var code: Int32 = 0
                        if let nsError = error as NSError? {
                            code = nsError.domain == NSPOSIXErrorDomain ? Int32(nsError.code) : -1
                            if nsError.domain != NSPOSIXErrorDomain {
                                self.lastError = nsError.localizedDescription
                            }
                        }
                        self.handleExit(code: code)
                    }
                }
                return
            } catch {
                lastError = "Shell Helper launch failed: \(error.localizedDescription) — using sandboxed process."
                unixTask = nil
            }
        }

        // Fallback: same script body, run as an in-sandbox Process.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // `zsh -c body arg0 arg1…` — $0 is the first extra argument, so pass a placeholder.
        process.arguments = ["-c", ShellExecutor.terminalHelperScriptBody, "ari-term"] + args
        process.currentDirectoryURL = workspace
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = outPipe
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where ["API_KEY", "SECRET", "TOKEN", "PASSWORD"].contains(where: { key.uppercased().contains($0) }) {
            env.removeValue(forKey: key)
        }
        env["PATH"] = ShellExecutor.hostAwarePATH(base: env["PATH"])
        env["ARI_SANDBOX"] = "1"
        process.environment = env
        process.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            Task { @MainActor in
                guard let self, self.generation == gen else { return }
                self.handleExit(code: code)
            }
        }
        do {
            try process.run()
        } catch {
            cleanupHandles()
            throw StartError(message: "Could not start terminal: \(error.localizedDescription)")
        }
        self.process = process
        backend = .sandboxedProcess
        isStarting = true
        isAlive = true
    }

    /// Terminate the shell and release everything. Safe to call repeatedly.
    func stop() {
        guard isAlive || process != nil || unixTask != nil else { return }
        generation += 1
        // Round 15: written NOW (a short bounded retry), not from a background queue: `cleanupHandles()` below unlinks the FIFO at once, so the async write
        // opened a path that no longer existed and the helper never got `kill 0`. A shell that ignores SIGHUP (nohup, trap '' HUP) then outlived the closed tab.
        sendControlNow("kill 0")
        if let process, process.isRunning {
            process.terminate()
        }
        // Closing stdin makes script(1) hang up the pty → the shell gets SIGHUP.
        cleanupHandles()
        process = nil
        unixTask = nil
        isAlive = false
        isStarting = false
        if holdsSecurityScope, let workspaceURL {
            workspaceURL.stopAccessingSecurityScopedResource()
            holdsSecurityScope = false
        }
    }

    private func handleExit(code: Int32) {
        exitStatus = code
        isAlive = false
        isStarting = false
        cleanupHandles()
        process = nil
        unixTask = nil
        let note = "\r\n\u{1B}[90m[session ended · exit \(code)]\u{1B}[0m\r\n"
        ingest(Data(note.utf8))
        if holdsSecurityScope, let workspaceURL {
            workspaceURL.stopAccessingSecurityScopedResource()
            holdsSecurityScope = false
        }
    }

    private func cleanupHandles() {
        stdoutReader?.readabilityHandler = nil
        try? stdinWriter?.close()
        try? stdoutReader?.close()
        stdinWriter = nil
        stdoutReader = nil
        if let controlFIFOPath {
            unlink(controlFIFOPath)
        }
        controlFIFOPath = nil
    }

    // MARK: - I/O

    func write(_ data: Data) {
        guard isAlive, let stdinWriter, !data.isEmpty else { return }
        do {
            try stdinWriter.write(contentsOf: data)
        } catch {
            lastError = "write failed: \(error.localizedDescription)"
        }
    }

    func write(_ text: String) {
        write(Data(text.utf8))
    }

    /// Send a named key. Names mirror what the agent's `terminal_key` tool accepts.
    @discardableResult
    func sendKey(_ name: String) -> Bool {
        let key = name.lowercased().replacingOccurrences(of: "_", with: "-")
        let bytes: [UInt8]
        switch key {
        case "enter", "return", "cr": bytes = [0x0D]
        case "tab": bytes = [0x09]
        case "escape", "esc": bytes = [0x1B]
        case "backspace", "delete": bytes = [0x7F]
        case "space": bytes = [0x20]
        case "up": bytes = Array("\u{1B}[A".utf8)
        case "down": bytes = Array("\u{1B}[B".utf8)
        case "right": bytes = Array("\u{1B}[C".utf8)
        case "left": bytes = Array("\u{1B}[D".utf8)
        case "home": bytes = Array("\u{1B}[H".utf8)
        case "end": bytes = Array("\u{1B}[F".utf8)
        case "pageup", "page-up": bytes = Array("\u{1B}[5~".utf8)
        case "pagedown", "page-down": bytes = Array("\u{1B}[6~".utf8)
        case "eof": bytes = [0x04]
        default:
            // ctrl-<letter> → control code (ctrl-c = 0x03, ctrl-d = 0x04, …)
            if key.hasPrefix("ctrl-") || key.hasPrefix("control-") || key.hasPrefix("c-"),
               let letter = key.split(separator: "-").last, letter.count == 1,
               let scalar = letter.unicodeScalars.first?.value,
               scalar >= 0x61, scalar <= 0x7A {
                bytes = [UInt8(scalar - 0x60)]
            } else if key.hasPrefix("f"), let n = Int(key.dropFirst()), (1...12).contains(n) {
                let codes = [11, 12, 13, 14, 15, 17, 18, 19, 20, 21, 23, 24]
                bytes = Array("\u{1B}[\(codes[n - 1])~".utf8)
            } else {
                return false
            }
        }
        write(Data(bytes))
        return true
    }

    /// Size change from the local (on-screen) view.
    func resize(cols: Int, rows: Int) {
        localViewerSize = (Self.clampCols(cols), Self.clampRows(rows))
        applyEffectiveSize()
    }

    /// Size change from a remote viewer. Honoured only when the user opted in.
    func resizeFromRemote(cols: Int, rows: Int) {
        remoteViewerSize = (Self.clampCols(cols), Self.clampRows(rows))
        applyEffectiveSize()
    }

    func clearRemoteViewerSize() {
        guard remoteViewerSize != nil else { return }
        remoteViewerSize = nil
        applyEffectiveSize()
    }

    private func applyEffectiveSize() {
        var c = localViewerSize?.cols ?? cols
        var r = localViewerSize?.rows ?? rows
        if TerminalMirrorSettings.remoteResizeEnabled, let remote = remoteViewerSize {
            c = max(c, remote.cols)
            r = max(r, remote.rows)
        }
        setSize(cols: c, rows: r)
    }

    /// A size is bounded wherever it comes from: SwiftTerm allocates cols x rows cells, so a peer that sends
    /// 2_000_000_000 x 2_000_000_000 would exhaust memory (and Int.max would trap on the multiplication).
    nonisolated static func clampCols(_ v: Int) -> Int { min(max(2, v), 500) }
    nonisolated static func clampRows(_ v: Int) -> Int { min(max(2, v), 200) }

    private func setSize(cols: Int, rows: Int) {
        let c = Self.clampCols(cols), r = Self.clampRows(rows)
        guard c != self.cols || r != self.rows || isStarting else { return }
        self.cols = c
        self.rows = r
        mirror.resize(cols: c, rows: r)
        guard isAlive else { return }
        sendControl("\(c) \(r)")
    }

    /// Write one line to the helper's control FIFO from a background thread.
    /// The reader only has the FIFO open while it is waiting, so ENXIO just
    /// means "between iterations" — retry briefly.
    private func sendControl(_ line: String) {
        guard let path = controlFIFOPath else { return }
        let payload = Data((line + "\n").utf8)
        DispatchQueue.global(qos: .userInitiated).async {
            for _ in 0..<40 {
                let fd = open(path, O_WRONLY | O_NONBLOCK)
                if fd >= 0 {
                    _ = payload.withUnsafeBytes { buf in
                        Darwin.write(fd, buf.baseAddress, buf.count)
                    }
                    close(fd)
                    return
                }
                if errno != ENXIO { return }
                usleep(25_000)
            }
        }
    }

    /// Write one line to the control FIFO on the calling thread, retrying ENXIO ("no reader at this instant") for at most about 100 ms.
    private func sendControlNow(_ line: String) {
        guard let path = controlFIFOPath else { return }
        let payload = Data((line + "\n").utf8)
        for _ in 0..<10 {
            let fd = open(path, O_WRONLY | O_NONBLOCK)
            if fd >= 0 {
                _ = payload.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                close(fd)
                return
            }
            if errno != ENXIO { return }
            usleep(10_000)
        }
    }

    private func attachReader(_ handle: FileHandle, generation gen: Int) {
        handle.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                return
            }
            // DispatchQueue.main is FIFO — keeps byte order, unlike unstructured Tasks.
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                if self.isStarting { self.isStarting = false }
                self.ingest(data)
            }
        }
    }

    private func ingest(_ data: Data) {
        replayBuffer.append(data)
        if replayBuffer.count > replayLimit {
            replayBuffer.removeFirst(replayBuffer.count - replayLimit)
        }
        mirror.feed(byteArray: [UInt8](data))
        outputSequence &+= 1
        onOutput?(data)
        onMirrorOutput?(data, outputSequence)
    }

    // MARK: - Screen snapshot

    /// Plain-text view of the terminal (scrollback + screen), last `maxLines` lines.
    func screenText(maxLines: Int = 80) -> String {
        let data = mirror.getBufferAsData(kind: .active)
        guard var text = String(data: data, encoding: .utf8) else { return "" }
        text = text.replacingOccurrences(of: "\u{0}", with: "")
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        if lines.count > maxLines { lines = Array(lines.suffix(maxLines)) }
        return lines.joined(separator: "\n")
    }

    var cursorPosition: (x: Int, y: Int) {
        mirror.getCursorLocation()
    }

    // MARK: - Helpers

    private static func makeControlFIFO(for id: UUID) -> String? {
        let dir = NSTemporaryDirectory()
        let path = (dir as NSString).appendingPathComponent("ari-term-\(id.uuidString.prefix(8)).ctl")
        unlink(path)
        guard mkfifo(path, 0o600) == 0 else {
            print("⚠️ [PTYShellSession] mkfifo failed: \(String(cString: strerror(errno)))")
            return nil
        }
        return path
    }

    /// Receives title / cwd updates from the headless mirror terminal.
    private final class MirrorDelegate: TerminalDelegate {
        weak var owner: PTYShellSession?
        func send(source: Terminal, data: ArraySlice<UInt8>) {
            // Query responses (DA, cursor position…) from the mirror are dropped —
            // the on-screen view answers those for the real shell.
        }
        func setTerminalTitle(source: Terminal, title: String) {
            Task { @MainActor [weak owner] in owner?.title = title }
        }
        func hostCurrentDirectoryUpdated(source: Terminal) {
            let dir = source.hostCurrentDirectory
            Task { @MainActor [weak owner] in
                guard let dir, let url = URL(string: dir), url.isFileURL || !dir.hasPrefix("file:") else { return }
                owner?.cwdDisplay = url.isFileURL ? url.path : dir
            }
        }
    }
}

#else

// iOS: no local PTY. A remote mirror (over Remote Dispatch) will conform to
// `TerminalByteStream` instead; this stub keeps shared sidebar models compiling.
@MainActor
final class PTYShellSession: ObservableObject, Identifiable, TerminalByteStream {
    enum Backend: String { case helper, sandboxedProcess }
    let id: UUID
    @Published private(set) var isAlive = false
    @Published private(set) var isStarting = false
    @Published private(set) var backend: Backend?
    @Published private(set) var title: String = ""
    @Published private(set) var cwdDisplay: String = ""
    @Published private(set) var exitStatus: Int32?
    @Published private(set) var cols: Int = 80
    @Published private(set) var rows: Int = 24
    @Published private(set) var outputSequence: UInt64 = 0
    @Published private(set) var lastError: String?
    var onOutput: ((Data) -> Void)?
    var onMirrorOutput: ((Data, UInt64) -> Void)?
    private(set) var replayBuffer = Data()

    init(id: UUID = UUID()) { self.id = id }
    func resizeFromRemote(cols: Int, rows: Int) {}
    func clearRemoteViewerSize() {}
    func start(workspace: URL, cols: Int? = nil, rows: Int? = nil) throws {}
    func stop() {}
    func write(_ data: Data) {}
    func write(_ text: String) {}
    @discardableResult func sendKey(_ name: String) -> Bool { false }
    func resize(cols: Int, rows: Int) {}
    func screenText(maxLines: Int = 80) -> String { "" }
}

#endif
