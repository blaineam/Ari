//
//  OpenCodeManager.swift
//  Ari
//
//  OpenCode CLI integration for macOS
//

import Foundation
#if os(macOS)
import AppKit
#endif

#if os(macOS)
@MainActor
class OpenCodeManager: ObservableObject {
    static let shared = OpenCodeManager()

    @Published var isOpenCodeInstalled: Bool = false
    @Published var isInstalling: Bool = false
    @Published var lastSelectedFolder: URL?

    private init() {
        // Run check asynchronously to avoid blocking UI thread
        Task {
            await checkOpenCodeInstallation()
        }
    }

    /// Execute a command in Terminal using AppleScript
    private func runTerminalCommand(command: String, debugMessage: String, completion: @escaping (Bool, String) -> Void) {
        // Use AppleScript to run command in Terminal
        let appleScriptString = """
        tell application "Terminal"
            do script "\(command)"
            activate
        end tell
        """

        var error: NSDictionary?
        if let script = NSAppleScript(source: appleScriptString) {
            script.executeAndReturnError(&error)
            if let error = error {
                let errorMessage = error["NSAppleScriptErrorMessage"] as? String ?? error.description

                var helpMessage = "Failed to automate Terminal.\n\n"

                // Check if this is a permission error
                if errorMessage.contains("-1743") || errorMessage.contains("not allowed") {
                    helpMessage += "To grant permission:\n"
                    helpMessage += "1. Open System Settings > Privacy & Security > Automation\n"
                    helpMessage += "2. Find 'Ari' and enable 'Terminal'\n"
                    helpMessage += "3. Try again\n\n"
                }

                helpMessage += "Error: \(errorMessage)"
                completion(false, helpMessage)
            } else {
                completion(true, "Command executed successfully in Terminal")
            }
        } else {
            completion(false, "Failed to create AppleScript")
        }
    }

    func checkOpenCodeInstallation() async {
        // Check if opencode CLI is available in PATH on background thread
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/which")
            process.arguments = ["opencode"]

            let pipe = Pipe()
            process.standardOutput = pipe

            do {
                try process.run()
                process.waitUntilExit()

                await MainActor.run {
                    self.isOpenCodeInstalled = process.terminationStatus == 0
                }
            } catch {
                await MainActor.run {
                    self.isOpenCodeInstalled = false
                }
            }
        }.value
    }

    func setupOpenCode(apiKeys: [String: String], ollamaModels: [String] = [], completion: @escaping (Bool, String) -> Void) {
        guard !isInstalling else {
            completion(false, "Installation already in progress")
            return
        }

        // Build installation command
        var installCommands = [
            "export PATH=\"/usr/local/bin:/opt/homebrew/bin:$HOME/.local/bin:$PATH\"",
            "echo 'Installing OpenCode CLI...'",
            // Check if opencode is already installed
            "if command -v opencode &> /dev/null; then",
            "  echo 'OpenCode is already installed'",
            "else",
            "  echo 'Downloading and installing OpenCode...'",
            "  curl -fsSL https://opencode.ai/install | bash",
            "fi"
        ]

        // Write auth JSON to ~/.local/share/opencode/auth.json
        var authDict: [String: String] = [:]

        if let anthropicKey = apiKeys["Anthropic_API_Key"], !anthropicKey.isEmpty {
            authDict["anthropic"] = anthropicKey
        }

        if let openaiKey = apiKeys["OpenAI_API_Key"], !openaiKey.isEmpty {
            authDict["openai"] = openaiKey
        }

        if let grokKey = apiKeys["Grok_API_Key"], !grokKey.isEmpty {
            authDict["groq"] = grokKey
        }

        if !authDict.isEmpty {
            installCommands.append("mkdir -p ~/.local/share/opencode")

            // Build JSON string for auth using cat with heredoc
            // Each provider needs to be an object with "type": "api" and "key": "..."
            installCommands.append("cat > ~/.local/share/opencode/auth.json << 'EOFAUTH'")
            installCommands.append("{")
            var authIndex = 0
            for (provider, key) in authDict {
                let comma = authIndex < authDict.count - 1 ? "," : ""
                installCommands.append("  \"\(provider)\": {")
                installCommands.append("    \"type\": \"api\",")
                installCommands.append("    \"key\": \"\(key)\"")
                installCommands.append("  }\(comma)")
                authIndex += 1
            }
            installCommands.append("}")
            installCommands.append("EOFAUTH")
            installCommands.append("echo 'API keys configured in ~/.local/share/opencode/auth.json'")
        }

        // Write config JSON to ~/.config/opencode/opencode.json with Ollama models
        if !ollamaModels.isEmpty {
            installCommands.append("mkdir -p ~/.config/opencode")

            // Build JSON for Ollama models using cat with heredoc
            installCommands.append("cat > ~/.config/opencode/opencode.json << 'EOFCONFIG'")
            installCommands.append("{")
            installCommands.append("  \"$schema\": \"https://opencode.ai/config.json\",")
            installCommands.append("  \"provider\": {")
            installCommands.append("    \"ollama\": {")
            installCommands.append("      \"npm\": \"@ai-sdk/openai-compatible\",")
            installCommands.append("      \"name\": \"Ollama (local)\",")
            installCommands.append("      \"options\": {")
            installCommands.append("        \"baseURL\": \"http://localhost:11434/v1\"")
            installCommands.append("      },")
            installCommands.append("      \"models\": {")

            for (index, model) in ollamaModels.enumerated() {
                let comma = index < ollamaModels.count - 1 ? "," : ""
                // Capitalize first letter of model name for display
                let displayName = model.prefix(1).uppercased() + model.dropFirst()
                installCommands.append("        \"\(model)\": {")
                installCommands.append("          \"name\": \"\(displayName)\"")
                installCommands.append("        }\(comma)")
            }

            installCommands.append("      }")
            installCommands.append("    }")
            installCommands.append("  }")
            installCommands.append("}")
            installCommands.append("EOFCONFIG")
            installCommands.append("echo 'Ollama models configured in ~/.config/opencode/opencode.json'")
        }

        installCommands.append("echo ''")
        installCommands.append("echo 'OpenCode CLI installed and configured successfully!'")
        installCommands.append("echo 'Press any key to close this window...'")
        installCommands.append("read -n 1")

        let commandString = installCommands.joined(separator: "\n")

        // Escape the command string for AppleScript
        let escapedCommand = commandString
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        isInstalling = true

        runTerminalCommand(
            command: escapedCommand,
            debugMessage: "Since you're running from Xcode, the installation command has been copied to your clipboard.\n\nPlease:\n1. Open Terminal app\n2. Paste the command (⌘V)\n3. Press Enter to run it\n\nThe command will install OpenCode and configure your API keys."
        ) { [weak self] success, message in
            if success {
                // Give time for installation to complete
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                    Task {
                        await self?.checkOpenCodeInstallation()
                        await MainActor.run {
                            self?.isInstalling = false
                        }
                    }
                }
                completion(true, "OpenCode installation has been initiated in Terminal. Please wait for the installation to complete, then try launching OpenCode again.")
            } else {
                self?.isInstalling = false
                completion(false, message)
            }
        }
    }

    func launchOpenCode(at folderURL: URL, apiKeys: [String: String]) {
        lastSelectedFolder = folderURL

        // Build launch commands
        let launchCommands = [
            "export PATH=\"/usr/local/bin:/opt/homebrew/bin:$HOME/.local/bin:$PATH\"",
            "cd '\(folderURL.path)'",
            "opencode"
        ]

        let commandString = launchCommands.joined(separator: "; ")

        // Escape the command string for AppleScript
        let escapedCommand = commandString
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        runTerminalCommand(
            command: escapedCommand,
            debugMessage: "Since you're running from Xcode, the launch command has been copied to your clipboard.\n\nPlease:\n1. Open Terminal app\n2. Paste the command (⌘V)\n3. Press Enter to run it\n\nThis will launch OpenCode in the folder:\n\(folderURL.path)"
        ) { success, message in
            if success {
                print("✅ Launched OpenCode at: \(folderURL.path)")
            } else {
                print("❌ Failed to launch OpenCode: \(message)")

                // Show error alert to user
                let alert = NSAlert()
                alert.messageText = "Failed to Launch OpenCode"
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }

    func pickFolderAndLaunchOpenCode(apiKeys: [String: String]) {
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = false
        openPanel.canChooseDirectories = true
        openPanel.allowsMultipleSelection = false
        openPanel.title = "Select Folder for OpenCode"
        openPanel.message = "Choose a folder where you want to launch OpenCode CLI"

        // Set initial directory to last selected folder or Documents
        if let lastFolder = lastSelectedFolder {
            openPanel.directoryURL = lastFolder
        } else {
            openPanel.directoryURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        }

        openPanel.begin { [weak self] response in
            if response == .OK, let selectedURL = openPanel.url {
                self?.launchOpenCode(at: selectedURL, apiKeys: apiKeys)
            }
        }
    }
}
#endif
