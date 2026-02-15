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

    /// Open Terminal app (doesn't require special permissions)
    func openTerminal() {
        let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.openApplication(at: terminalURL, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Copy text to clipboard
    private func copyToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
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
            authDict["xai"] = grokKey
        }

        if let googleKey = apiKeys["Google_API_Key"], !googleKey.isEmpty {
            authDict["google"] = googleKey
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

        let commandString = installCommands.joined(separator: "\n")

        // Copy to clipboard
        copyToClipboard(commandString)

        isInstalling = true

        // Return success with instructions
        let instructions = """
        Setup commands have been copied to your clipboard!

        Next steps:
        1. Click "Open Terminal" below
        2. In Terminal, paste the commands (⌘V)
        3. Press Enter to run the installation
        4. Wait for installation to complete

        The commands will:
        • Install OpenCode CLI
        • Configure your API keys
        \(ollamaModels.isEmpty ? "" : "• Set up Ollama models")

        After installation, to launch OpenCode:
        1. Open Terminal
        2. Navigate to your project folder: cd /path/to/your/project
        3. Run: opencode

        OpenCode will start with the same API access as Ari, plus direct code capabilities.
        """

        // Reset installing flag after a delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            self.isInstalling = false
        }

        completion(true, instructions)
    }

    func launchOpenCode(at folderURL: URL, apiKeys: [String: String]) {
        lastSelectedFolder = folderURL

        // Build launch commands
        let launchCommands = [
            "export PATH=\"/usr/local/bin:/opt/homebrew/bin:$HOME/.local/bin:$PATH\"",
            "cd '\(folderURL.path)'",
            "opencode"
        ]

        let commandString = launchCommands.joined(separator: "\n")

        // Copy to clipboard
        copyToClipboard(commandString)

        // Open Terminal
        openTerminal()

        // Show success message
        let alert = NSAlert()
        alert.messageText = "OpenCode Launch Command Copied"
        alert.informativeText = """
        The launch command has been copied to your clipboard and Terminal has been opened.

        In Terminal:
        1. Paste the command (⌘V)
        2. Press Enter to launch OpenCode

        OpenCode will open in:
        \(folderURL.path)
        """
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()

        print("✅ Launch command copied for: \(folderURL.path)")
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
