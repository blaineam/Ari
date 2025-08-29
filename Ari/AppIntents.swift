//
//  AppIntents.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import Foundation
import AppIntents

struct AskAri: AppIntent {
    static var title: LocalizedStringResource = "Ask Ari"
    static var description = IntentDescription("Ask Ari your AI assistant a question and get a response")
    
    @Parameter(title: "Question")
    var question: String
    
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        // Create a bot instance
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let selectedModel = UserDefaults.standard.string(forKey: "SelectedLocalModel") ?? "Llama-3_2-3B-Instruct-f16.gguf"
        let modelPath = documentsPath.appendingPathComponent(selectedModel).path
        
        let bot = Bot(modelPath, false, nil, false)
        
        // Get response
        await bot.respond(to: question)
        let response = bot.response
        
        return .result(value: response, dialog: IntentDialog(stringLiteral: response))
    }
    
    static var parameterSummary: some ParameterSummary {
        Summary("Ask \(\.$question)")
    }
}

class AppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskAri(),
            phrases: [
                "Ask \(.applicationName)",
                "Question for \(.applicationName)",
                "Talk to \(.applicationName)"
            ],
            shortTitle: "Ask Ari",
            systemImageName: "bubble.left.and.bubble.right"
        )
    }
}
