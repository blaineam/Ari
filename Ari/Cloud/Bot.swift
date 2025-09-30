//
//  Bot.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import Foundation
import SwiftUI
import Combine
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - Image Compression Utilities
#if os(iOS)
extension UIImage {
    func compressedForAPI() -> Data? {
        // Resize to max 2048x2048 while maintaining aspect ratio
        let resized = self.resized(to: CGSize(width: 2048, height: 2048))
        // Compress to JPEG with 0.7 quality
        return resized.jpegData(compressionQuality: 0.7)
    }

    func resized(to targetSize: CGSize) -> UIImage {
        let size = self.size

        let widthRatio  = targetSize.width  / size.width
        let heightRatio = targetSize.height / size.height

        // Use the smaller ratio to maintain aspect ratio
        let scaleFactor = min(widthRatio, heightRatio)

        // Don't upscale images
        let finalScale = min(scaleFactor, 1.0)

        let scaledSize = CGSize(width: size.width * finalScale, height: size.height * finalScale)

        let renderer = UIGraphicsImageRenderer(size: scaledSize)
        return renderer.image { _ in
            self.draw(in: CGRect(origin: .zero, size: scaledSize))
        }
    }
}
#else
extension NSImage {
    func compressedForAPI() -> Data? {
        // Resize to max 2048x2048 while maintaining aspect ratio
        let resized = self.resized(to: CGSize(width: 2048, height: 2048))

        // Convert to JPEG with 0.7 quality
        guard let tiffData = resized.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData) else { return nil }

        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    func resized(to targetSize: CGSize) -> NSImage {
        let size = self.size

        let widthRatio  = targetSize.width  / size.width
        let heightRatio = targetSize.height / size.height

        // Use the smaller ratio to maintain aspect ratio
        let scaleFactor = min(widthRatio, heightRatio)

        // Don't upscale images
        let finalScale = min(scaleFactor, 1.0)

        let scaledSize = CGSize(width: size.width * finalScale, height: size.height * finalScale)

        let resizedImage = NSImage(size: scaledSize)
        resizedImage.lockFocus()

        NSGraphicsContext.current?.imageInterpolation = .high
        self.draw(in: CGRect(origin: .zero, size: scaledSize))

        resizedImage.unlockFocus()
        return resizedImage
    }
}
#endif

class Bot: LLM {
    @Published var error: String? = nil
    @Published var working = false
    var speechMode = false
    
    @AppStorage("UseSelectedModel") var useSelectedModel: Bool = true
    @AppStorage("SelectedCloudProvider") var selectedCloudProvider: ModelProvider = .openai
    @AppStorage("SelectedOpenAIModel") var selectedOpenAIModel: String = "gpt-4"
    @AppStorage("SelectedGrokModel") var selectedGrokModel: String = "grok-4"
    @AppStorage("SelectedAnthropicModel") var selectedAnthropicModel: String = "claude-sonnet-4-20250514"
    @AppStorage("SelectedOllamaModel") var selectedOllamaModel: String = "llama3.2"
    @AppStorage("AutoSelectOpenAI") var autoSelectOpenAI: Bool = false
    @AppStorage("AutoSelectGrok") var autoSelectGrok: Bool = false
    @AppStorage("AutoSelectAnthropic") var autoSelectAnthropic: Bool = false
    
    let selectedModelClient = CloudModelClient()
    
    init(_ path: String?, _ isVerbose: Bool? = true, _ modelUrl: URL? = nil, _ isThinking: Bool? = false, history: [Chat] = [], forceCloudModel: Bool? = nil) {
        super.init(from: path ?? "", history: history)
        // Don't set an error for cloud models (path is nil/empty for cloud)
        // The error property is only relevant for local model loading failures
        
        // If explicitly told to use cloud or local, override the AppStorage value
        if let forceCloud = forceCloudModel {
            self.useSelectedModel = forceCloud
        }
        
        // Set up response bindings after initialization
        setupResponseBindings()
        
        // Initialize response from current model
        DispatchQueue.main.async {
            self.updateResponseFromCurrentModel()
            print("🤖 Bot initialized with useSelectedModel: \(self.useSelectedModel)")
        }
    }
    
    deinit {
        // Cancel subscriptions
        cloudOutputCancellable?.cancel()
        localOutputCancellable?.cancel()
        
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
                let errorMessage = formatErrorMessage(error, provider: selectedCloudProvider)
                await selectedModelClient.setOutput(to: errorMessage)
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
        await respond(to: input, with: image != nil ? [image!] : [], isUsingSpeech: isUsingSpeech)
    }

    @MainActor
    func respond(to input: String, with images: [UIImage], isUsingSpeech: Bool = false) async {
        await selectedModelClient.clearOutput()
        working = true
        speechMode = isUsingSpeech
        
        if useSelectedModel {
            do {
                let apiKey: String
                var response: String

                // Convert images to compressed data array (max 2048x2048, quality 0.7)
                let imageDataArray = images.compactMap { $0.compressedForAPI() }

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
                        imageDataArray: imageDataArray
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
                        imageDataArray: imageDataArray,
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
                        imageDataArray: imageDataArray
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
                let errorMessage = formatErrorMessage(error, provider: selectedCloudProvider)
                await selectedModelClient.setOutput(to: errorMessage)
            }
        } else {
            // Use local model with image support
            await super.respond(to: input, with: images.first)
        }
        
        working = false
    }
    #endif
    
    #if os(macOS)
    @MainActor
    override func respond(to input: String, with image: NSImage?) async {
        await respond(to: input, with: image != nil ? [image!] : [])
    }

    @MainActor
    func respond(to input: String, with images: [NSImage]) async {
        await selectedModelClient.clearOutput()
        working = true
        
        if useSelectedModel {
            do {
                let apiKey: String
                var response: String

                // Convert NSImages to compressed data array (max 2048x2048, quality 0.7)
                let imageDataArray = images.compactMap { $0.compressedForAPI() }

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
                        imageDataArray: imageDataArray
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
                        imageDataArray: imageDataArray,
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
                        imageDataArray: imageDataArray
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
                let errorMessage = formatErrorMessage(error, provider: selectedCloudProvider)
                await selectedModelClient.setOutput(to: errorMessage)
            }
        } else {
            // Use local model with image support
            await super.respond(to: input, with: images.first)
        }
        
        working = false
    }
    #endif
    
    @Published private(set) var response: String = ""
    
    private var cloudOutputCancellable: AnyCancellable?
    private var localOutputCancellable: AnyCancellable?
    
    private func setupResponseBindings() {
        // Bind to cloud model output
        cloudOutputCancellable = selectedModelClient.$output
            .sink { [weak self] newOutput in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    if self.useSelectedModel {
                        self.response = newOutput
                    }
                }
            }
        
        // Bind to local model output  
        localOutputCancellable = self.$output
            .sink { [weak self] newOutput in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    if !self.useSelectedModel {
                        self.response = newOutput
                    }
                }
            }
    }
    
    func updateResponseFromCurrentModel() {
        DispatchQueue.main.async {
            let newResponse: String
            if self.useSelectedModel {
                newResponse = self.selectedModelClient.output
            } else {
                newResponse = self.output
            }
            
            if self.response != newResponse {
                self.response = newResponse
                print("🤖 Manually updated Bot.response: '\(self.response.prefix(50))...' (was: '\(self.response.prefix(50))...')")
            }
        }
    }
    
    private func formatErrorMessage(_ error: Error, provider: ModelProvider) -> String {
        var message = "❌ An error occurred"
        
        // Add provider context
        switch provider {
        case .openai:
            message += " with OpenAI"
        case .grok:
            message += " with Grok"
        case .anthropic:
            message += " with Anthropic"
        case .ollama:
            message += " with Ollama"
        case .drawThings:
            message += " with Draw Things"
        case .local:
            message += " with local model"
        }
        
        message += ":\n\n"
        
        // Parse error for specific issues
        let errorDesc = error.localizedDescription.lowercased()
        let errorString = String(describing: error)
        
        // Check for common API errors
        if errorDesc.contains("401") || errorDesc.contains("unauthorized") || errorDesc.contains("api key") {
            message += "**Authentication Failed**\n"
            message += "• Please check your API key in Settings (key icon)\n"
            message += "• Ensure the key has not expired or been revoked"
        } else if errorDesc.contains("429") || errorDesc.contains("rate limit") {
            message += "**Rate Limit Exceeded**\n"
            message += "• You've made too many requests\n"
            message += "• Please wait a moment before trying again"
        } else if errorDesc.contains("400") || errorDesc.contains("bad request") {
            message += "**Invalid Request**\n"
            if errorDesc.contains("max_tokens") || errorDesc.contains("max_completion_tokens") {
                message += "• The model doesn't support the requested token limit\n"
            } else if errorDesc.contains("model") {
                message += "• The selected model may not be available\n"
                message += "• Try selecting a different model"
            } else {
                message += "• The request format or parameters may be incorrect\n"
            }
        } else if errorDesc.contains("404") || errorDesc.contains("not found") {
            message += "**Model or Endpoint Not Found**\n"
            message += "• The selected model may not exist or be available\n"
            message += "• Try selecting a different model"
        } else if errorDesc.contains("500") || errorDesc.contains("502") || errorDesc.contains("503") {
            message += "**Server Error**\n"
            message += "• The API service is experiencing issues\n"
            message += "• Please try again in a few moments"
        } else if errorDesc.contains("timeout") || errorDesc.contains("timed out") {
            message += "**Request Timeout**\n"
            message += "• The request took too long to complete\n"
            message += "• Try a shorter prompt or check your connection"
        } else if errorDesc.contains("connection") || errorDesc.contains("network") {
            message += "**Connection Error**\n"
            message += "• Please check your internet connection\n"
            message += "• The API server may be unreachable"
        } else if errorDesc.contains("json") || errorDesc.contains("decode") {
            message += "**Response Format Error**\n"
            message += "• The API returned an unexpected response\n"
            message += "• This may be a temporary issue"
        } else {
            // Generic error with details
            message += error.localizedDescription
        }
        
        // Add debug info for specific errors
        if errorString.contains("ModelError") {
            message += "\n\n**Debug:** \(errorString)"
        }
        
        return message
    }
}