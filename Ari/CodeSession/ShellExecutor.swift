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
        "open", "osascript", "launchctl"
    ]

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

    init(workingDirectory: URL) {
        self.workingDirectory = workingDirectory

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

    /// The content of the helper script that runs outside the App Sandbox.
    /// Uses login shell (-l) to inherit the user's PATH, DEVELOPER_DIR, etc.
    private static let helperScriptContent = """
    #!/bin/zsh -l
    # Ari Shell Helper — runs outside the App Sandbox via NSUserUnixTask
    # Arguments: <working_directory> <command>

    # Sanitize sensitive environment variables
    unset ANTHROPIC_API_KEY OPENAI_API_KEY GROK_API_KEY GOOGLE_API_KEY 2>/dev/null

    # Change to the requested working directory
    cd "$1" 2>/dev/null || { echo "Failed to cd to: $1" >&2; exit 1; }
    shift

    # Execute the command
    eval "$@"
    """

    /// URL of the Application Scripts directory for this app
    static var applicationScriptsDirectory: URL? {
        try? FileManager.default.url(
            for: .applicationScriptsDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )
    }

    /// URL of the helper script
    static var helperScriptURL: URL? {
        applicationScriptsDirectory?.appendingPathComponent("exec.sh")
    }

    /// Check if the unsandboxed helper script is installed
    static var isHelperInstalled: Bool {
        guard let url = helperScriptURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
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
        panel.title = "Setup Shell Access"
        panel.message = "Ari needs to install a helper script to run shell commands like git, swift, and npm.\n\nSelect the folder below and click \"Open\" to complete setup."
        panel.prompt = "Open"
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

        // Write the helper script
        let scriptURL = selectedURL.appendingPathComponent("exec.sh")
        try helperScriptContent.write(to: scriptURL, atomically: true, encoding: .utf8)

        // Make it executable (rwxr-xr-x)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: scriptURL.path
        )

        print("✅ [ShellExecutor] Helper script installed at: \(scriptURL.path)")
    }

    // MARK: - Execution

    /// Execute a shell command with timeout.
    /// Tries unsandboxed execution (NSUserUnixTask) first if the helper is installed,
    /// then falls back to sandboxed execution (Process) which works for basic commands.
    func execute(command: String, timeout: TimeInterval = 30) async throws -> CommandResult {
        // Security check
        if needsApproval(command) {
            throw NeedsApprovalError(command: command, binaryName: extractBinaryName(command))
        }

        // Try unsandboxed execution first (runs outside the App Sandbox)
        if Self.isHelperInstalled {
            do {
                return try await executeUnsandboxed(command: command, timeout: timeout)
            } catch {
                // If NSUserUnixTask fails for a non-command reason, fall through to sandboxed
                print("⚠️ [ShellExecutor] Unsandboxed execution failed: \(error.localizedDescription), trying sandboxed...")
            }
        }

        // Fall back to sandboxed execution (works for basic commands like ls, cat, grep)
        return try await executeSandboxed(command: command, timeout: timeout)
    }

    /// Execute a command outside the sandbox using NSUserUnixTask
    private func executeUnsandboxed(command: String, timeout: TimeInterval) async throws -> CommandResult {
        guard let scriptURL = Self.helperScriptURL,
              FileManager.default.fileExists(atPath: scriptURL.path) else {
            throw HelperNotInstalledError()
        }

        let task = try NSUserUnixTask(url: scriptURL)

        let outPipe = Pipe()
        let errPipe = Pipe()
        task.standardOutput = outPipe.fileHandleForWriting
        task.standardError = errPipe.fileHandleForWriting

        let startTime = Date()
        let workDir = workingDirectory.path

        // Execute with timeout using TaskGroup
        let result: CommandResult = try await withThrowingTaskGroup(of: CommandResult.self) { group in
            // Main execution task
            group.addTask {
                try await withCheckedThrowingContinuation { continuation in
                    task.execute(withArguments: [workDir, command]) { error in
                        // Close write ends so reads complete
                        outPipe.fileHandleForWriting.closeFile()
                        errPipe.fileHandleForWriting.closeFile()

                        let stdoutData = outPipe.fileHandleForReading.readDataToEndOfFile()
                        let stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()

                        let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
                        let stderr = String(data: stderrData, encoding: .utf8) ?? ""
                        let duration = Date().timeIntervalSince(startTime)

                        // Extract exit code from error if present
                        var exitCode: Int32 = 0
                        if let nsError = error as? NSError {
                            if nsError.domain == NSPOSIXErrorDomain {
                                // Non-zero exit code from the script
                                exitCode = Int32(nsError.code)
                            } else {
                                // Some other error (script not found, permission denied, etc.)
                                continuation.resume(throwing: nsError)
                                return
                            }
                        }

                        // Truncate very long output
                        let maxLength = 50000
                        let truncatedStdout = stdout.count > maxLength
                            ? String(stdout.prefix(maxLength)) + "\n... (output truncated)"
                            : stdout

                        continuation.resume(returning: CommandResult(
                            command: command,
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

            // Return whichever finishes first
            let firstResult = try await group.next()!
            group.cancelAll()
            return firstResult
        }

        return result
    }

    /// Execute a command inside the sandbox using Process (limited — some tools like xcrun won't work)
    private func executeSandboxed(command: String, timeout: TimeInterval) async throws -> CommandResult {
        return try await withCheckedThrowingContinuation { continuation in
            let startTime = Date()

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", command]
            process.currentDirectoryURL = workingDirectory

            // Sanitize environment
            var env = ProcessInfo.processInfo.environment
            let sensitiveKeys = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GROK_API_KEY",
                                "GOOGLE_API_KEY", "API_KEY", "SECRET", "TOKEN", "PASSWORD"]
            for key in env.keys {
                for sensitive in sensitiveKeys {
                    if key.uppercased().contains(sensitive) {
                        env.removeValue(forKey: key)
                    }
                }
            }
            process.environment = env

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            // Timeout handling
            let timeoutTask = DispatchWorkItem {
                if process.isRunning {
                    process.terminate()
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutTask)

            do {
                try process.run()
                process.waitUntilExit()
                timeoutTask.cancel()

                let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

                let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
                var stderr = String(data: stderrData, encoding: .utf8) ?? ""
                let duration = Date().timeIntervalSince(startTime)

                // Detect sandbox-related errors and append helpful guidance
                if stderr.contains("App Sandbox") || stderr.contains("sandbox") {
                    if !Self.isHelperInstalled {
                        stderr += "\n\n[Hint: This command failed due to App Sandbox restrictions. Use 'Setup Shell Access' in the code session menu to enable full shell command support.]"
                    }
                }

                // Truncate very long output
                let maxLength = 50000
                let truncatedStdout = stdout.count > maxLength
                    ? String(stdout.prefix(maxLength)) + "\n... (output truncated)"
                    : stdout

                continuation.resume(returning: CommandResult(
                    command: command,
                    exitCode: process.terminationStatus,
                    stdout: truncatedStdout,
                    stderr: stderr,
                    duration: duration
                ))
            } catch {
                timeoutTask.cancel()
                continuation.resume(throwing: error)
            }
        }
    }
}

#endif
