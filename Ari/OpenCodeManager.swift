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
        checkOpenCodeInstallation()
    }

    func checkOpenCodeInstallation() {
        // Check if opencode CLI is available in PATH
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        process.arguments = ["opencode"]

        let pipe = Pipe()
        process.standardOutput = pipe

        do {
            try process.run()
            process.waitUntilExit()

            if process.terminationStatus == 0 {
                isOpenCodeInstalled = true
            } else {
                isOpenCodeInstalled = false
            }
        } catch {
            isOpenCodeInstalled = false
        }
    }

    func setupOpenCode(apiKeys: [String: String], completion: @escaping (Bool, String) -> Void) {
        guard !isInstalling else {
            completion(false, "Installation already in progress")
            return
        }

        isInstalling = true

        // Install opencode CLI via curl
        let installScript = """
        #!/bin/bash
        set -e

        # Download and install opencode
        curl -fsSL https://cli.anthropic.com/install.sh | sh

        # Configure API keys from Ari settings
        """

        var configScript = installScript

        // Add OpenAI API key if available
        if let openaiKey = apiKeys["OpenAI_API_Key"], !openaiKey.isEmpty {
            configScript += "\nopencode config set --provider openai --api-key \"\(openaiKey)\""
        }

        // Add Anthropic API key if available
        if let anthropicKey = apiKeys["Anthropic_API_Key"], !anthropicKey.isEmpty {
            configScript += "\nopencode config set --provider anthropic --api-key \"\(anthropicKey)\""
        }

        // Add Grok API key if available
        if let grokKey = apiKeys["Grok_API_Key"], !grokKey.isEmpty {
            configScript += "\nopencode config set --provider grok --api-key \"\(grokKey)\""
        }

        configScript += "\n\necho 'OpenCode CLI installed and configured successfully!'"

        // Create temporary script file
        let tempDir = FileManager.default.temporaryDirectory
        let scriptURL = tempDir.appendingPathComponent("install_opencode.sh")

        do {
            try configScript.write(to: scriptURL, atomically: true, encoding: .utf8)

            // Make script executable
            let chmodProcess = Process()
            chmodProcess.executableURL = URL(fileURLWithPath: "/bin/chmod")
            chmodProcess.arguments = ["+x", scriptURL.path]
            try chmodProcess.run()
            chmodProcess.waitUntilExit()

            // Open Terminal and run the installation script
            let script = """
            tell application "Terminal"
                activate
                do script "bash '\(scriptURL.path)' && echo '\\nPress any key to close this window...' && read -n 1"
            end tell
            """

            var error: NSDictionary?
            if let appleScript = NSAppleScript(source: script) {
                appleScript.executeAndReturnError(&error)

                if error == nil {
                    // Give it a moment to complete, then check installation
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                        self?.checkOpenCodeInstallation()
                        self?.isInstalling = false
                        completion(true, "OpenCode installation initiated in Terminal")
                    }
                } else {
                    isInstalling = false
                    completion(false, "Failed to launch Terminal: \(error?["NSAppleScriptErrorMessage"] ?? "Unknown error")")
                }
            } else {
                isInstalling = false
                completion(false, "Failed to create AppleScript")
            }
        } catch {
            isInstalling = false
            completion(false, "Failed to create installation script: \(error.localizedDescription)")
        }
    }

    func launchOpenCode(at folderURL: URL, apiKeys: [String: String]) {
        lastSelectedFolder = folderURL

        // Prepare environment variables for API keys
        var envVars = ""
        if let openaiKey = apiKeys["OpenAI_API_Key"], !openaiKey.isEmpty {
            envVars += "export OPENAI_API_KEY='\(openaiKey)' && "
        }
        if let anthropicKey = apiKeys["Anthropic_API_Key"], !anthropicKey.isEmpty {
            envVars += "export ANTHROPIC_API_KEY='\(anthropicKey)' && "
        }
        if let grokKey = apiKeys["Grok_API_Key"], !grokKey.isEmpty {
            envVars += "export GROK_API_KEY='\(grokKey)' && "
        }

        // Build command to cd to folder and launch opencode
        let command = "\(envVars)cd '\(folderURL.path)' && opencode"

        // Open Terminal and run opencode
        let script = """
        tell application "Terminal"
            activate
            do script "\(command)"
        end tell
        """

        var error: NSDictionary?
        if let appleScript = NSAppleScript(source: script) {
            appleScript.executeAndReturnError(&error)

            if let error = error {
                print("❌ Failed to launch OpenCode: \(error["NSAppleScriptErrorMessage"] ?? "Unknown error")")
            } else {
                print("✅ Launched OpenCode at: \(folderURL.path)")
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
