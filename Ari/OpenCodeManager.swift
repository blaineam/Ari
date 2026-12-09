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

    /// Copy text to clipboard with auto-clear after 120 seconds (contains API keys)
    private func copyToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        // Concealed marker: clipboard managers and history tools skip the entry
        // instead of keeping the API keys in it indefinitely.
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        // Auto-clear after 120 seconds since clipboard may contain API keys
        let changeCount = pasteboard.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
            if NSPasteboard.general.changeCount == changeCount {
                NSPasteboard.general.clearContents()
            }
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
            authDict["xai"] = grokKey
        }

        if let googleKey = apiKeys["Google_API_Key"], !googleKey.isEmpty {
            authDict["google"] = googleKey
        }

        if !authDict.isEmpty {
            // Keys are written owner-only: the default umask leaves auth.json world-readable.
            installCommands.append("umask 077")
            installCommands.append("mkdir -p ~/.local/share/opencode && chmod 700 ~/.local/share/opencode")

            // Build JSON using proper serialization to prevent injection via special characters in keys
            var authJSON: [String: [String: String]] = [:]
            for (provider, key) in authDict {
                authJSON[provider] = ["type": "api", "key": key]
            }
            if let jsonData = try? JSONSerialization.data(withJSONObject: authJSON, options: [.prettyPrinted, .sortedKeys]),
               let jsonString = String(data: jsonData, encoding: .utf8) {
                // Use single-quoted heredoc (EOFAUTH) to prevent shell expansion
                installCommands.append("cat > ~/.local/share/opencode/auth.json << 'EOFAUTH'")
                installCommands.append(jsonString)
                installCommands.append("EOFAUTH")
                installCommands.append("chmod 600 ~/.local/share/opencode/auth.json")
            }
            installCommands.append("echo 'API keys configured in ~/.local/share/opencode/auth.json'")
        }

        // Write config JSON to ~/.config/opencode/opencode.json with Ollama models
        if !ollamaModels.isEmpty {
            installCommands.append("mkdir -p ~/.config/opencode")

            // Build config JSON using proper serialization to prevent injection via model names
            var modelsDict: [String: [String: String]] = [:]
            for model in ollamaModels {
                let displayName = model.prefix(1).uppercased() + model.dropFirst()
                modelsDict[model] = ["name": String(displayName)]
            }
            let configDict: [String: Any] = [
                "$schema": "https://opencode.ai/config.json",
                "provider": [
                    "ollama": [
                        "npm": "@ai-sdk/openai-compatible",
                        "name": "Ollama (local)",
                        "options": ["baseURL": "http://localhost:11434/v1"],
                        "models": modelsDict
                    ]
                ]
            ]
            if let jsonData = try? JSONSerialization.data(withJSONObject: configDict, options: [.prettyPrinted, .sortedKeys]),
               let jsonString = String(data: jsonData, encoding: .utf8) {
                // Use single-quoted heredoc to prevent shell expansion
                installCommands.append("cat > ~/.config/opencode/opencode.json << 'EOFCONFIG'")
                installCommands.append(jsonString)
                installCommands.append("EOFCONFIG")
            }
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
            "cd '\(folderURL.path.replacingOccurrences(of: "'", with: "'\\''"))'",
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
