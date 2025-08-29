//
//  Bot.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import Foundation
import SwiftUI

class Bot: LLM {
    @Published var error: String? = nil
    @Published var working = false
    var speechMode = false
    
    @AppStorage("UseSelectedModel") var useSelectedModel: Bool = false
    @AppStorage("SelectedCloudProvider") var selectedCloudProvider: ModelProvider = .openai
    @AppStorage("SelectedOpenAIModel") var selectedOpenAIModel: String = "gpt-4"
    @AppStorage("SelectedGrokModel") var selectedGrokModel: String = "grok-4"
    @AppStorage("SelectedAnthropicModel") var selectedAnthropicModel: String = "claude-sonnet-4-20250514"
    @AppStorage("SelectedOllamaModel") var selectedOllamaModel: String = "llama3.2"
    @AppStorage("AutoSelectOpenAI") var autoSelectOpenAI: Bool = false
    @AppStorage("AutoSelectGrok") var autoSelectGrok: Bool = false
    @AppStorage("AutoSelectAnthropic") var autoSelectAnthropic: Bool = false
    
    let selectedModelClient = CloudModelClient()
    
    init(_ path: String?, _ isVerbose: Bool? = true, _ modelUrl: URL? = nil, _ isThinking: Bool? = false, history: [Chat] = []) {
        super.init(from: path ?? "", history: history)
        if path == "" || path == nil {
            self.error = "No path given"
        }
    }
    
    deinit {
        // Ensure cleanup happens before deallocation
        cleanup()
    }
    
    @MainActor
    func respond(to input: String, isUsingSpeech: Bool = false) async {
        await selectedModelClient.clearOutput()
        working = true
        speechMode = isUsingSpeech
        
        if useSelectedModel {
            do {
                let apiKey: String
                var response: String
                
                switch selectedCloudProvider {
                case .openai:
                    guard let key = UserDefaults.standard.string(forKey: "OpenAI_API_Key"), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your OpenAI API key")
                        working = false
                        return
                    }
                    apiKey = key
                    let modelToUse = autoSelectOpenAI ? ModelSelectionHelper.selectOptimalModel(for: input, provider: .openai) : selectedOpenAIModel
                    response = try await selectedModelClient.makeOpenAIRequest(
                        prompt: input,
                        model: modelToUse,
                        apiKey: apiKey,
                        history: history
                    )
                    
                case .grok:
                    guard let key = UserDefaults.standard.string(forKey: "Grok_API_Key"), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your Grok API key")
                        working = false
                        return
                    }
                    apiKey = key
                    let modelToUse = autoSelectGrok ? ModelSelectionHelper.selectOptimalModel(for: input, provider: .grok) : selectedGrokModel
                    let webSearchEnabled = UserDefaults.standard.bool(forKey: "Grok_Web_Search_Enabled")
                    let maxSearchResults = UserDefaults.standard.integer(forKey: "Grok_Max_Search_Results")
                    let grokResponse = try await selectedModelClient.makeGrokRequest(
                        prompt: input,
                        model: modelToUse,
                        apiKey: apiKey,
                        history: history,
                        enableWebSearch: webSearchEnabled,
                        maxSearchResults: maxSearchResults > 0 ? maxSearchResults : 10
                    )
                    response = grokResponse.content
                    
                    // Append citations if available
                    if let citations = grokResponse.citations, !citations.isEmpty {
                        response += "\n\n📚 Sources:\n" + citations.enumerated().map { index, url in
                            "\(index + 1). \(url)"
                        }.joined(separator: "\n")
                    }
                    
                case .anthropic:
                    guard let key = UserDefaults.standard.string(forKey: "Anthropic_API_Key"), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your Anthropic API key")
                        working = false
                        return
                    }
                    apiKey = key
                    let modelToUse = autoSelectAnthropic ? ModelSelectionHelper.selectOptimalModel(for: input, provider: .anthropic) : selectedAnthropicModel
                    response = try await selectedModelClient.makeAnthropicRequest(
                        prompt: input,
                        model: modelToUse,
                        apiKey: apiKey,
                        history: history
                    )
                    
                case .ollama:
                    let baseURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? "http://localhost:11434"
                    response = try await selectedModelClient.makeOllamaRequest(
                        prompt: input,
                        model: selectedOllamaModel,
                        baseURL: baseURL,
                        history: history
                    )
                    
                case .local:
                    // This shouldn't happen when useSelectedModel is true
                    await selectedModelClient.setOutput(to: "Local model selected but cloud model requested")
                    working = false
                    return
                    
                case .drawThings:
                    // Draw Things is for image generation, not text
                    await selectedModelClient.setOutput(to: "Draw Things is only for image generation. Please select a text model.")
                    working = false
                    return
                }
                
                await selectedModelClient.setOutput(to: response)
                
                // Update history for cloud models
                history.append(Chat(role: .user, content: input))
                history.append(Chat(role: .bot, content: response))
            } catch {
                await selectedModelClient.setOutput(to: "Error: \(error.localizedDescription)")
            }
        } else {
            // Use local model
            await super.respond(to: input)
        }
        
        working = false
    }
    
    #if os(iOS)
    @MainActor
    func respond(to input: String, with image: UIImage?, isUsingSpeech: Bool = false) async {
        await selectedModelClient.clearOutput()
        working = true
        speechMode = isUsingSpeech
        
        if useSelectedModel {
            do {
                let apiKey: String
                var response: String
                
                switch selectedCloudProvider {
                case .openai:
                    guard let key = UserDefaults.standard.string(forKey: "OpenAI_API_Key"), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your OpenAI API key")
                        working = false
                        return
                    }
                    apiKey = key
                    response = try await selectedModelClient.makeOpenAIRequest(
                        prompt: input,
                        model: selectedOpenAIModel,
                        apiKey: apiKey,
                        history: history,
                        imageData: image?.jpegData(compressionQuality: 0.8)
                    )
                    
                case .grok:
                    guard let key = UserDefaults.standard.string(forKey: "Grok_API_Key"), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your Grok API key")
                        working = false
                        return
                    }
                    apiKey = key
                    let webSearchEnabled = UserDefaults.standard.bool(forKey: "Grok_Web_Search_Enabled")
                    let maxSearchResults = UserDefaults.standard.integer(forKey: "Grok_Max_Search_Results")
                    let grokResponse = try await selectedModelClient.makeGrokRequest(
                        prompt: input,
                        model: selectedGrokModel,
                        apiKey: apiKey,
                        history: history,
                        imageData: image?.jpegData(compressionQuality: 0.8),
                        enableWebSearch: webSearchEnabled,
                        maxSearchResults: maxSearchResults > 0 ? maxSearchResults : 10
                    )
                    response = grokResponse.content
                    
                    // Append citations if available
                    if let citations = grokResponse.citations, !citations.isEmpty {
                        response += "\n\n📚 Sources:\n" + citations.enumerated().map { index, url in
                            "\(index + 1). \(url)"
                        }.joined(separator: "\n")
                    }
                    
                case .anthropic:
                    guard let key = UserDefaults.standard.string(forKey: "Anthropic_API_Key"), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your Anthropic API key")
                        working = false
                        return
                    }
                    apiKey = key
                    response = try await selectedModelClient.makeAnthropicRequest(
                        prompt: input,
                        model: selectedAnthropicModel,
                        apiKey: apiKey,
                        history: history,
                        imageData: image?.jpegData(compressionQuality: 0.8)
                    )
                    
                case .ollama:
                    // Ollama doesn't support images yet in our implementation
                    let baseURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? "http://localhost:11434"
                    response = try await selectedModelClient.makeOllamaRequest(
                        prompt: input,
                        model: selectedOllamaModel,
                        baseURL: baseURL,
                        history: history
                    )
                    
                case .local:
                    // This shouldn't happen when useSelectedModel is true
                    await selectedModelClient.setOutput(to: "Local model selected but cloud model requested")
                    working = false
                    return
                    
                case .drawThings:
                    // Draw Things is for image generation, not text
                    await selectedModelClient.setOutput(to: "Draw Things is only for image generation. Please select a text model.")
                    working = false
                    return
                }
                
                await selectedModelClient.setOutput(to: response)
                
                // Update history for cloud models
                history.append(Chat(role: .user, content: input))
                history.append(Chat(role: .bot, content: response))
            } catch {
                await selectedModelClient.setOutput(to: "Error: \(error.localizedDescription)")
            }
        } else {
            // Use local model with image support
            await super.respond(to: input, with: image)
        }
        
        working = false
    }
    #endif
    
    #if os(macOS)
    @MainActor
    override func respond(to input: String, with image: NSImage?) async {
        await selectedModelClient.clearOutput()
        working = true
        
        if useSelectedModel {
            do {
                let apiKey: String
                var response: String
                
                switch selectedCloudProvider {
                case .openai:
                    guard let key = UserDefaults.standard.string(forKey: "OpenAI_API_Key"), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your OpenAI API key")
                        working = false
                        return
                    }
                    apiKey = key
                    
                    // Convert NSImage to Data
                    var imageData: Data? = nil
                    if let image = image,
                       let tiffData = image.tiffRepresentation,
                       let bitmap = NSBitmapImageRep(data: tiffData) {
                        imageData = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
                    }
                    
                    response = try await selectedModelClient.makeOpenAIRequest(
                        prompt: input,
                        model: selectedOpenAIModel,
                        apiKey: apiKey,
                        history: history,
                        imageData: imageData
                    )
                    
                case .grok:
                    guard let key = UserDefaults.standard.string(forKey: "Grok_API_Key"), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your Grok API key")
                        working = false
                        return
                    }
                    apiKey = key
                    
                    // Convert NSImage to Data
                    var imageData: Data? = nil
                    if let image = image,
                       let tiffData = image.tiffRepresentation,
                       let bitmap = NSBitmapImageRep(data: tiffData) {
                        imageData = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
                    }
                    
                    let webSearchEnabled = UserDefaults.standard.bool(forKey: "Grok_Web_Search_Enabled")
                    let maxSearchResults = UserDefaults.standard.integer(forKey: "Grok_Max_Search_Results")
                    let grokResponse = try await selectedModelClient.makeGrokRequest(
                        prompt: input,
                        model: selectedGrokModel,
                        apiKey: apiKey,
                        history: history,
                        imageData: imageData,
                        enableWebSearch: webSearchEnabled,
                        maxSearchResults: maxSearchResults > 0 ? maxSearchResults : 10
                    )
                    response = grokResponse.content
                    
                    // Append citations if available
                    if let citations = grokResponse.citations, !citations.isEmpty {
                        response += "\n\n📚 Sources:\n" + citations.enumerated().map { index, url in
                            "\(index + 1). \(url)"
                        }.joined(separator: "\n")
                    }
                    
                case .anthropic:
                    guard let key = UserDefaults.standard.string(forKey: "Anthropic_API_Key"), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your Anthropic API key")
                        working = false
                        return
                    }
                    apiKey = key
                    
                    // Convert NSImage to Data
                    var imageData: Data? = nil
                    if let image = image,
                       let tiffData = image.tiffRepresentation,
                       let bitmap = NSBitmapImageRep(data: tiffData) {
                        imageData = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
                    }
                    
                    response = try await selectedModelClient.makeAnthropicRequest(
                        prompt: input,
                        model: selectedAnthropicModel,
                        apiKey: apiKey,
                        history: history,
                        imageData: imageData
                    )
                    
                case .ollama:
                    // Ollama doesn't support images yet in our implementation
                    let baseURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? "http://localhost:11434"
                    response = try await selectedModelClient.makeOllamaRequest(
                        prompt: input,
                        model: selectedOllamaModel,
                        baseURL: baseURL,
                        history: history
                    )
                    
                case .local:
                    // This shouldn't happen when useSelectedModel is true
                    await selectedModelClient.setOutput(to: "Local model selected but cloud model requested")
                    working = false
                    return
                    
                case .drawThings:
                    // Draw Things is for image generation, not text
                    await selectedModelClient.setOutput(to: "Draw Things is only for image generation. Please select a text model.")
                    working = false
                    return
                }
                
                await selectedModelClient.setOutput(to: response)
                
                // Update history for cloud models
                history.append(Chat(role: .user, content: input))
                history.append(Chat(role: .bot, content: response))
            } catch {
                await selectedModelClient.setOutput(to: "Error: \(error.localizedDescription)")
            }
        } else {
            // Use local model with image support
            await super.respond(to: input, with: image)
        }
        
        working = false
    }
    #endif
    
    var response: String {
        useSelectedModel ? selectedModelClient.output : super.output
    }
}