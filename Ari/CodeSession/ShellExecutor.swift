//
//  ShellExecutor.swift
//  Ari
//
//  Sandboxed shell command execution with whitelist-based approval (macOS only)
//

import Foundation

#if os(macOS)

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

    // MARK: - Execution

    /// Execute a shell command with timeout
    func execute(command: String, timeout: TimeInterval = 30) async throws -> CommandResult {
        // Security check
        if needsApproval(command) {
            throw NeedsApprovalError(command: command, binaryName: extractBinaryName(command))
        }

        return try await withCheckedThrowingContinuation { continuation in
            let startTime = Date()

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", command]
            process.currentDirectoryURL = workingDirectory

            // Sanitize environment
            var env = ProcessInfo.processInfo.environment
            // Remove sensitive keys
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
                let stderr = String(data: stderrData, encoding: .utf8) ?? ""
                let duration = Date().timeIntervalSince(startTime)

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
