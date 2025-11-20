//
//  AriApp.swift
//  Ari
//
//  Created by Blaine Miller on 3/25/24.
//

import SwiftUI

@main
struct AriApp: App {
    #if os(macOS)
    @StateObject private var openCodeManager = OpenCodeManager.shared
    #endif

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        #if os(macOS)
        .commands {
            CommandGroup(after: .appSettings) {
                Button(openCodeManager.isOpenCodeInstalled ? "Launch OpenCode..." : "Setup OpenCode...") {
                    handleOpenCodeAction()
                }
                .keyboardShortcut("O", modifiers: [.command, .shift])
            }
        }
        #endif
    }

    #if os(macOS)
    @MainActor
    private func handleOpenCodeAction() {
        // Gather API keys from UserDefaults
        var apiKeys: [String: String] = [:]

        if let openaiKey = UserDefaults.standard.string(forKey: "OpenAI_API_Key") {
            apiKeys["OpenAI_API_Key"] = openaiKey
        }
        if let anthropicKey = UserDefaults.standard.string(forKey: "Anthropic_API_Key") {
            apiKeys["Anthropic_API_Key"] = anthropicKey
        }
        if let grokKey = UserDefaults.standard.string(forKey: "Grok_API_Key") {
            apiKeys["Grok_API_Key"] = grokKey
        }

        if openCodeManager.isOpenCodeInstalled {
            // Launch OpenCode with folder picker
            openCodeManager.pickFolderAndLaunchOpenCode(apiKeys: apiKeys)
        } else {
            // Setup OpenCode
            openCodeManager.setupOpenCode(apiKeys: apiKeys) { success, message in
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = success ? "OpenCode Setup" : "Setup Error"
                    alert.informativeText = message
                    alert.alertStyle = success ? .informational : .warning
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            }
        }
    }
    #endif
}
